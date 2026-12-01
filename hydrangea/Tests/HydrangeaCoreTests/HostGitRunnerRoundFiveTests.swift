import Foundation
import Testing

@testable import HydrangeaCore

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

// h3-sdk-fix-5-q2: the package's hardened git brought to the app's rounds 6d/6e and to review sdk-2 (A-1, P-1). One
// test (or more) per item; each fails on the code before this round (the report, `.orchestra-notes/h3-sdk-fix-5-q2.md`,
// says why for each). Real git runs only in throwaway folders with made-up values, and through the runner with the
// builder's DEBUG seams set to fixtures. Item 6 (the Codex plugin's rollout paths) is tested in
// `HydrangeaPluginCodexTests/CodexRolloutPathRoundFiveTests.swift`: this target cannot import the plugin.

#if !os(Windows)
@Suite("Host git (SDK): round five of the package's fixes", .serialized)
struct HostGitRunnerRoundFiveTests {
    // MARK: Item 1: the autostash named in `packed-refs` (review sdk-2 A-1)

    /// Protects `autostashFinding`'s `packed-refs` search and its use in `prepare` and through the runner, for a main
    /// checkout (C is `<repo>/.git`) and a linked worktree (C is the main `.git`, G is `<C>/worktrees/<id>`): a line
    /// `<id> MERGE_AUTOSTASH` with no loose file refuses the follower's `merge --ff-only`, and nothing is applied. A line
    /// that merely contains the name inside another ref's name is no match. The control at the end, plain git in the
    /// linked worktree, applies the very same plant ("Applied autostash.", the file appears): the setup is the one that
    /// was applied. Before this round the gate never read `packed-refs`, so both merges ran and applied the stash.
    @Test func anAutostashNamedOnlyInPackedRefsIsRefusedInAMainAndALinkedWorktree() async throws {
        #if DEBUG
        guard let git = r5Git() else { return }
        let root = try r5Temporary()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let repo = root + "/repo"
        try r5Repository(git, at: repo)
        try r5Write("one\n", to: repo + "/a")
        try r5Run(git, ["add", "a"], in: repo)
        try r5Run(git, ["commit", "-q", "-m", "one"], in: repo)
        try r5Run(git, ["checkout", "-q", "-b", "ahead"], in: repo)
        try r5Write("two\n", to: repo + "/a")
        try r5Run(git, ["commit", "-q", "-am", "two"], in: repo)
        try r5Run(git, ["checkout", "-q", "main"], in: repo)
        try r5Run(git, ["worktree", "add", "-q", root + "/wt", "-b", "wtb", "main"], in: repo)
        try r5Write("stashed\n", to: repo + "/s")
        try r5Run(git, ["add", "s"], in: repo)
        let stash = try r5Run(git, ["stash", "create"], in: repo).output.trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(!stash.isEmpty)
        try r5Run(git, ["reset", "-q", "--hard"], in: repo)
        try? FileManager.default.removeItem(atPath: repo + "/s")
        let packed = repo + "/.git/packed-refs"
        try r5Write(stash + " MERGE_AUTOSTASH\n", to: packed)
        #expect(!FileManager.default.fileExists(atPath: repo + "/.git/MERGE_AUTOSTASH"))

        let main = try #require(r5Location(repo))
        let linked = try #require(r5Location(root + "/wt"))
        #expect(linked.commonDirectory == main.commonDirectory && linked.gitDirectory != main.gitDirectory)
        let merge = ["merge", "--ff-only", "--quiet", "ahead"]
        #expect(r5Prepare(merge, cwd: repo, commonDirectory: main.commonDirectory).failureValue == .autostashPresent)
        #expect(r5Prepare(merge, cwd: root + "/wt", commonDirectory: linked.commonDirectory).failureValue
            == .autostashPresent)
        #expect(HostGitHardening.autostashFinding(gitDirectory: linked.gitDirectory, commonDirectory: linked.commonDirectory)
            == .autostash("packed-refs"))

        let before = try r5Run(git, ["rev-parse", "HEAD"], in: repo).output
        try await r5WithFixtures(root) {
            for place in [repo, root + "/wt"] {
                await #expect(throws: HostGitSDKRefusal.autostashPresent) {
                    _ = try await GitRunner(executable: git).run(merge, in: place, timeout: 120)
                }
                #expect(!FileManager.default.fileExists(atPath: place + "/s"), "the planted stash was not applied")
                #expect(try r5Run(git, ["rev-parse", "HEAD"], in: place).output == before)
            }
            // The name inside another ref's name is no match: the same merge runs.
            try r5Write(stash + " refs/heads/xMERGE_AUTOSTASH\n", to: packed)
            #expect(HostGitHardening.autostashFinding(gitDirectory: main.gitDirectory, commonDirectory: main.commonDirectory)
                == nil)
            #expect(try await GitRunner(executable: git).run(merge, in: repo, timeout: 120).ok)
        }
        // Control: plain git applies the same plant in the linked worktree. h3-sdk-linux-1: from git 2.44 on only (the
        // autostash became a ref there); 2.39.5 and 2.43.7 read only the loose `MERGE_AUTOSTASH` file and leave a packed
        // line alone (seen on Linux with both). On those the control is that plain git does NOT apply it.
        try r5Write(stash + " MERGE_AUTOSTASH\n", to: packed)
        try r5Run(git, ["merge", "--ff-only", "--quiet", "ahead"], in: root + "/wt")
        let gitVersion = HostGitHardening.parsedVersion(try r5Run(git, ["version"], in: root).output)
        if let gitVersion, gitVersion.major == 2, gitVersion.minor < 44 {
            #expect(!FileManager.default.fileExists(atPath: root + "/wt/s"),
                    "control: git before 2.44 never applies an autostash named only in packed-refs")
        } else {
            #expect(FileManager.default.fileExists(atPath: root + "/wt/s"), "control: plain git applies the packed autostash")
        }
        #endif
    }

    /// Protects `PackedRefsScan` (the app's round-6e search) and `packedRefsHoldAutostash`'s chunked read: the answer
    /// does not depend on where chunks are cut (every cut position, and two cuts), the line's boundaries are checked
    /// (another ref's name containing the name, a longer or shorter name, two spaces, a CR are no match), the last line
    /// without a newline counts, and a file whose `MERGE_AUTOSTASH` line straddles the 64 KiB read boundary is found.
    /// None of this existed before this round.
    @Test func packedRefsSearchIsIndependentOfChunkBoundaries() throws {
        let id = String(repeating: "a", count: 40)
        let texts: [(String, Bool)] = [
            ("# pack-refs with: peeled fully-peeled sorted\n\(id) refs/heads/main\n^\(id)\n\(id) MERGE_AUTOSTASH\n", true),
            ("\(id) refs/heads/main\n\(id) MERGE_AUTOSTASH", true),
            ("\(id) MERGE_AUTOSTASH\n\(id) refs/heads/x\n", true),
            ("\(id) refs/heads/xMERGE_AUTOSTASH\n", false), ("\(id) MERGE_AUTOSTASHx\n", false),
            ("\(id) MERGE_AUTOSTAS\n", false), ("\(id)  MERGE_AUTOSTASH\n", false), ("MERGE_AUTOSTASH\n", false),
            ("\(id) MERGE_AUTOSTASH\r\n", false), ("\(id) refs/MERGE_AUTOSTASH MERGE_AUTOSTASH\n", false), ("", false),
        ]
        func scanned(_ bytes: [UInt8], cuts: [Int]) -> Bool {
            var scan = HostGitHardening.PackedRefsScan()
            var start = 0
            for cut in cuts + [bytes.count] {
                bytes[start..<cut].withUnsafeBytes { scan.feed($0) }
                start = cut
            }
            return scan.finish()
        }
        for (text, wanted) in texts {
            let bytes = Array(text.utf8)
            for cut in 0...bytes.count {
                #expect(scanned(bytes, cuts: [cut]) == wanted, "cut \(cut) of \(text.debugDescription)")
                for second in stride(from: cut, through: bytes.count, by: 5) {
                    #expect(scanned(bytes, cuts: [cut, second]) == wanted, "cuts \(cut), \(second)")
                }
            }
        }

        let root = try r5Temporary()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let common = root + "/common"
        try FileManager.default.createDirectory(atPath: common, withIntermediateDirectories: false)
        #expect(HostGitHardening.packedRefsHoldAutostash(commonDirectory: common) == .absent)
        // A padding line with no space, so that the name's line starts 50 bytes before the first chunk ends.
        let chunk = HostGitHardening.packedRefsChunkSize
        let padding = String(repeating: "x", count: chunk - 50 - 1) + "\n"
        for (line, wanted) in [("\(id) MERGE_AUTOSTASH\n", true), ("\(id) refs/heads/xMERGE_AUTOSTASH\n", false),
                               ("\(id) MERGE_AUTOSTASH", true)] as [(String, Bool)]
        {
            try r5Write(padding + line, to: common + "/packed-refs")
            let nameStart = padding.utf8.count + 41
            #expect(nameStart < chunk && nameStart + 15 > chunk, "the name straddles the boundary")
            #expect(HostGitHardening.packedRefsHoldAutostash(commonDirectory: common) == (wanted ? .present : .absent))
        }
        #expect(HostGitHardening.packedRefsHoldAutostash(commonDirectory: root + "/missing") == .commonUnopenable)
    }

    /// Protects the mapping of an unreadable look to a LOCATION refusal (the app's `Finding.location`): a `packed-refs`
    /// that is a link or a directory, a `rebase-merge` link and a `rebase-apply` file refuse with `.linkBelowRoot`, never
    /// with `.autostashPresent`. Before this round a `packed-refs` link or directory was not looked at (the merge was
    /// prepared) and the rebase cases gave `.autostashPresent`.
    @Test func whatTheLookCannotReadIsALocationRefusal() throws {
        let root = try r5Temporary()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let repo = root + "/repo"
        let common = try r5HandmadeRepository(at: repo)
        let merge = ["merge", "--ff-only", "x"]
        func outcome() -> HostGitSDKRefusal? { r5Prepare(merge, cwd: repo, commonDirectory: common).failureValue }
        #expect(outcome() == nil)
        try r5Write("", to: root + "/target")
        #expect(symlink(root + "/target", common + "/packed-refs") == 0)
        #expect(outcome() == .linkBelowRoot)
        #expect(HostGitHardening.autostashFinding(gitDirectory: common, commonDirectory: common)?.code
            == "unreadable-packed-refs")
        try FileManager.default.removeItem(atPath: common + "/packed-refs")
        try FileManager.default.createDirectory(atPath: common + "/packed-refs", withIntermediateDirectories: false)
        #expect(outcome() == .linkBelowRoot)
        try FileManager.default.removeItem(atPath: common + "/packed-refs")
        try FileManager.default.createDirectory(atPath: root + "/elsewhere", withIntermediateDirectories: false)
        #expect(symlink(root + "/elsewhere", common + "/rebase-merge") == 0)
        #expect(outcome() == .linkBelowRoot)
        try FileManager.default.removeItem(atPath: common + "/rebase-merge")
        try r5Write("x\n", to: common + "/rebase-apply")
        #expect(outcome() == .linkBelowRoot)
        try FileManager.default.removeItem(atPath: common + "/rebase-apply")
        #expect(outcome() == nil)
        #expect(HostGitHardening.autostashFinding(gitDirectory: root + "/absent", commonDirectory: common)
            == .location(.pointerMismatch, "git-directory"))
    }

    /// Protects the runner's look after a gated call (`noteAutostashRaced`, the app's `hostgit.autostash.raced`): a git
    /// that leaves a `MERGE_AUTOSTASH` behind during the call (a stand-in that writes it and exits) is logged once, with
    /// the code and no path; a call the gate does not cover (`status`) logs nothing. Before this round there was no
    /// look after the call (and no log seam).
    @Test func anAutostashAppearingDuringTheCallIsLogged() async throws {
        #if DEBUG
        guard let git = r5Git() else { return }
        let root = try r5Temporary()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let repo = root + "/repo"
        try r5Repository(git, at: repo)
        try r5Write("one\n", to: repo + "/a")
        try r5Run(git, ["add", "a"], in: repo)
        try r5Run(git, ["commit", "-q", "-m", "one"], in: repo)
        try FileManager.default.createDirectory(atPath: root + "/bin", withIntermediateDirectories: false)
        let standIn = root + "/bin/git"
        try r5Write("""
            #!/bin/sh
            if [ "$1" = version ]; then echo "git version 2.56.0"; exit 0; fi
            for argument in "$@"; do
              if [ "$argument" = merge ]; then echo x > "$GIT_DIR/MERGE_AUTOSTASH"; exit 0; fi
            done
            exec \(git) "$@"

            """, to: standIn)
        #expect(chmod(standIn, 0o755) == 0)
        let log = root + "/log"
        try r5Write("", to: log)
        let sink: @Sendable (String) -> Void = { line in
            guard let handle = FileHandle(forWritingAtPath: log) else { return }
            handle.seekToEndOfFile()
            handle.write(Data((line + "\n").utf8))
            try? handle.close()
        }
        try await r5WithFixtures(root) {
            try await HostGitHardening.$testLogSink.withValue(sink) {
                let merged = try await GitRunner(executable: standIn).run(["merge", "--ff-only", "--quiet", "main"], in: repo,
                                                                          timeout: 120)
                #expect(merged.ok, "\(merged.stderr)")
                _ = try await GitRunner(executable: standIn).run(["status", "--porcelain"], in: repo, timeout: 120)
            }
        }
        let lines = try String(contentsOfFile: log, encoding: .utf8).split(separator: "\n").map(String.init)
        let raced = lines.filter { $0.hasPrefix("hostgit.autostash.raced ") }
        #expect(raced.count == 1, "\(lines)")
        #expect(raced.first?.contains("runner=sdk") == true && raced.first?.hasSuffix("verb=merge what=merge") == true)
        #expect(raced.allSatisfy { !$0.contains(root) }, "no path")
        #endif
    }

    // MARK: Item 2: the forms the gate refuses (the app's round 6e)

    /// Protects `appliesAutostash`, the app's `isAutostashGated` rule for rule: while an autostash exists every form of
    /// `merge`, `rebase`, `cherry-pick`, `revert` and `am` but the lone exact `--quit` is refused, and every `pull` and
    /// `commit`; `checkout`, every `reset` and every `stash` form pass. Before this round `cherry-pick -e x` and
    /// `revert -e x` (which start a child `git commit` that applies it) were prepared, and the lone `--quit` forms
    /// (which only store it) were refused.
    @Test func theGateCoversEveryFormButALoneQuit() throws {
        let refused: [[String]] = [
            ["merge", "x"], ["merge", "--quit", "x"], ["merge", "--qui"], ["merge", "--quit", "--"], ["rebase", "-r", "main"],
            ["rebase", "--quit", "--x"], ["cherry-pick", "-e", "x"], ["cherry-pick", "x"], ["revert", "-e", "x"],
            ["revert", "--no-edit", "x"], ["am", "--"], ["am", "mbox"], ["pull"], ["pull", "--quit"],
            ["commit", "--allow-empty", "-m", "x"], ["commit", "--quit"], ["merge"],
        ]
        let passing: [[String]] = [
            ["merge", "--quit"], ["rebase", "--quit"], ["cherry-pick", "--quit"], ["revert", "--quit"], ["am", "--quit"],
            ["reset", "--merge"], ["reset", "--hard"], ["reset", "-q"], ["checkout", "main"], ["stash", "list"],
            ["stash", "pop"], ["status"], ["update-ref", "refs/x", "HEAD"],
        ]
        for args in refused {
            #expect(HostGitHardening.appliesAutostash(verb: args[0], rest: Array(args.dropFirst())), "\(args)")
        }
        for args in passing {
            #expect(!HostGitHardening.appliesAutostash(verb: args[0], rest: Array(args.dropFirst())), "\(args)")
        }

        let root = try r5Temporary()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let repo = root + "/repo"
        let common = try r5HandmadeRepository(at: repo)
        try r5Write("0123456789012345678901234567890123456789\n", to: common + "/MERGE_AUTOSTASH")
        for args in [["cherry-pick", "-e", "x"], ["revert", "-e", "x"], ["merge", "--qui"]] {
            #expect(r5Prepare(args, cwd: repo, commonDirectory: common).failureValue == .autostashPresent, "\(args)")
        }
        for args in [["merge", "--quit"], ["rebase", "--quit"], ["reset", "--merge"], ["stash", "list"]] {
            #expect(r5Prepare(args, cwd: repo, commonDirectory: common).failureValue == nil, "\(args)")
        }
    }

    // MARK: Item 3: the option table (review sdk-2 P-1)

    /// The app's two lists, copied from `Sources/NucleicCore/Git/HostGitHardening.swift` (round 6d W1 section 7; the
    /// declarations `separateValueShort` and `separateValueLong`, lines 995-1014 as of h3-sdk-fix-6-r2). KEEP IN SYNC with
    /// that file. h3-sdk-fix-6-r2 (review sdk-3 S4-1): the comparison of this copy with the app's file is its own test,
    /// `HostGitRunnerRoundSixTests.theEmbeddedAppListsEqualTheAppsFile`, enabled only when the app's file is beside the
    /// package, so that where it is absent the run reports it SKIPPED instead of passing silently.
    static let appSeparateValueShort: Set<String> = [
        "-m", "-F", "-C", "-c", "-X", "-s", "-x", "-o", "-b", "-B", "-O", "-S", "-G", "-L", "-j", "-u", "-n", "-e", "-I",
        "-t", "-U", "-l",
    ]
    static let appSeparateValueLong: [String] = [
        "bundle-uri", "revision", "ref-format", "object-format", "initial-branch", "color-moved-ws", "diff-algorithm",
        "output-indicator-context", "output-indicator-new", "output-indicator-old", "ws-error-highlight", "contents",
        "ignore-rev", "ignore-revs-file", "create", "force-create", "whitespace",
        "message", "file", "onto", "exec", "strategy", "strategy-option", "upload-pack", "receive-pack", "origin",
        "branch", "reference", "reference-if-able", "depth", "shallow-since", "shallow-exclude", "deepen",
        "server-option", "jobs", "author", "committer", "grep", "format", "since", "until", "after", "before",
        "into-name", "template", "separate-git-dir", "config", "filter", "negotiation-tip", "refmap", "push-option",
        "repo", "output", "pathspec-from-file", "date", "cleanup", "trailer", "fixup", "squash", "reuse-message",
        "reedit-message", "skip", "max-count", "sort", "points-at", "contains", "merged", "no-merged", "set-upstream-to",
        "orphan", "conflict", "word-diff-regex", "anchored", "find-object", "encoding", "decorate-refs",
        "decorate-refs-exclude", "exclude", "glob", "branches", "tags", "remotes", "min-parents", "max-parents",
        "abbrev", "inter-hunk-context", "unified", "stat-width", "stat-name-width", "stat-graph-width", "stat-count",
        "relative", "line-prefix", "src-prefix", "dst-prefix", "ignore-matching-lines", "rotate-to", "skip-to",
        "untracked-files", "column", "recurse-submodules-default", "submodule-prefix", "upstream", "track", "shallow-file",
    ]

    /// Protects `separateValueShort` and `separateValueLong` against the app's lists, entry for entry, and the scan
    /// they serve: after each of the fourteen added options a `--end-of-options` is that option's value, so the
    /// `--upload-pack` after it is still found. Before this round `-l` and thirteen long options were missing.
    @Test func valueTakingOptionTablesEqualTheApps() throws {
        #expect(HostGitHardening.separateValueShort == Self.appSeparateValueShort)
        #expect(Set(HostGitHardening.separateValueLong) == Set(Self.appSeparateValueLong))
        #expect(HostGitHardening.separateValueLong.count == Self.appSeparateValueLong.count, "no duplicates either side")
        // The copy against the app's file: `HostGitRunnerRoundSixTests.theEmbeddedAppListsEqualTheAppsFile`.

        for option in ["--initial-branch", "--color-moved-ws", "--diff-algorithm", "--output-indicator-context",
                       "--output-indicator-new", "--output-indicator-old", "--ws-error-highlight", "--contents",
                       "--ignore-rev", "--ignore-revs-file", "--create", "--force-create", "--whitespace", "-l"]
        {
            #expect(r5Prepare(["clone", option, "--end-of-options", "--upload-pack=/x", "u", "d"]).failureValue
                == .verbRefusedInProfile, "\(option)")
        }
    }

    // MARK: Item 4: new repositories are files repositories (the app's round 6e, A2-6)

    /// Protects `insertsFilesRefFormat`, the flag's place in `prepare`, the `refFormat` undoing option and
    /// `GIT_DEFAULT_REF_FORMAT` in `absentKeys`: `init` and `clone` get `--ref-format=files` right after the verb from git
    /// 2.44.0 (not before, not for an unknown version); a caller's other value, a separate value and
    /// `--no-ref-format` are refused; the variable never reaches git. Through the runner (git 2.45 or later, where
    /// reftable exists): a caller's `GIT_DEFAULT_REF_FORMAT=reftable` makes a files repository. Before this round there
    /// was no flag, every form was prepared, and the variable made `init` create a reftable repository.
    @Test func newRepositoriesAreFilesRepositories() async throws {
        let root = try r5Temporary()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let target = root + "/fresh"
        try FileManager.default.createDirectory(atPath: target, withIntermediateDirectories: false)
        func argumentsAfterVerb(_ args: [String], version: String?) throws -> [String] {
            let prepared = try #require(r5Prepare(args, cwd: target, version: version).successValue).arguments
            let index = try #require(prepared.lastIndex(of: args[0]))
            return Array(prepared[(index + 1)...])
        }
        #expect(try argumentsAfterVerb(["init", "-q", "-b", "main"], version: "2.56.0")
            == ["--ref-format=files", "-q", "-b", "main"])
        #expect(try argumentsAfterVerb(["init", "-q"], version: "2.44.0") == ["--ref-format=files", "-q"])
        #expect(try argumentsAfterVerb(["init", "-q"], version: "2.43.7") == ["-q"])
        #expect(try argumentsAfterVerb(["init", "-q"], version: nil) == ["-q"])
        #expect(try argumentsAfterVerb(["init", "-q", "--ref-format=files"], version: "2.56.0")
            == ["--ref-format=files", "-q", "--ref-format=files"])
        #expect(try argumentsAfterVerb(["clone", "u", "d"], version: "2.47.3")
            == ["--ref-format=files", "--upload-pack=git-upload-pack", "u", "d"])
        for args in [["init", "--ref-format=reftable"], ["init", "--ref-format", "reftable"], ["init", "--ref-format"],
                     ["init", "--no-ref-format"], ["init", "--ref-form=reftable"], ["clone", "--ref-format=reftable", "u", "d"],
                     ["clone", "--no-ref-format", "u", "d"]]
        {
            #expect(r5Prepare(args, cwd: target).failureValue == .verbRefusedInProfile, "\(args)")
        }
        let value = ["GIT_DEFAULT_REF_FORMAT": "reftable"]
        #expect(try #require(r5Prepare(["init"], cwd: target, caller: value).successValue)
            .environment["GIT_DEFAULT_REF_FORMAT"] == nil)
        #expect(try #require(r5Prepare(["init"], cwd: target, inherited: value).successValue)
            .environment["GIT_DEFAULT_REF_FORMAT"] == nil)

        guard let git = r5Git(),
            let version = HostGitHardening.parsedVersion(try r5Run(git, ["version"], in: root).output),
            version.major > 2 || (version.major == 2 && version.minor >= 45)
        else { return }
        let result = try await GitRunner(executable: git).run(
            ["init", "-q", "-b", "main"], in: target, env: value, timeout: 60)
        #expect(result.ok, "\(result.stderr)")
        #expect(try String(contentsOfFile: target + "/.git/HEAD", encoding: .utf8) == "ref: refs/heads/main\n")
        #expect(!FileManager.default.fileExists(atPath: target + "/.git/reftable"))
    }

    // MARK: Item 5: a repository's includes are not followed by a call without the profile

    /// Protects the `--no-includes` an inert `config` read gets in `prepare`: the read no longer follows the
    /// repository's own `include.path` into another repository's config (E5: plain git, and the runner before this
    /// round, printed that repository's remote URL). Not inserted for a profiled call (`S/config` is rendered without
    /// the repository's includes and includes the profile's own file) or for a `config --file` call (no location;
    /// `--file` follows none by default). h3-sdk-fix-7 (C-2): an inert caller asking for `--includes` is refused here
    /// (`.verbRefusedInProfile`); the runner profiles such a read (`isInertQuery`). Before this round no flag was
    /// inserted.
    @Test func inertConfigReadsDoNotFollowTheRepositorysIncludes() async throws {
        let root = try r5Temporary()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let common = try r5HandmadeRepository(at: root + "/handmade")
        func afterConfig(_ args: [String], profile: String? = nil, common: String?) throws -> [String] {
            let prepared = try #require(r5Prepare(
                args, cwd: root + "/handmade", profileCommonDirectory: profile, commonDirectory: common
            ).successValue).arguments
            let index = try #require(prepared.lastIndex(of: "config"))
            return Array(prepared[(index + 1)...])
        }
        #expect(try afterConfig(["config", "--get", "a.b"], common: common) == ["--no-includes", "--get", "a.b"])
        #expect(try afterConfig(["config", "a.b"], common: common) == ["--no-includes", "a.b"])
        #expect(r5Prepare(
            ["config", "--includes", "--list"], cwd: root + "/handmade", commonDirectory: common
        ).failureValue == .verbRefusedInProfile)
        #expect(try afterConfig(["config", "--get", "a.b"], profile: root + "/S", common: common) == ["--get", "a.b"])
        #expect(try afterConfig(["config", "--file", root + "/f", "--get", "a.b"], common: nil)
            == ["--file", root + "/f", "--get", "a.b"])

        guard let git = r5Git() else { return }
        let other = root + "/other"
        let mine = root + "/mine"
        try r5Repository(git, at: other)
        try r5Run(git, ["remote", "add", "origin", "https://example.invalid/other.git"], in: other)
        try r5Repository(git, at: mine)
        try r5Run(git, ["config", "include.path", other + "/.git/config"], in: mine)
        #expect(try r5Run(git, ["config", "--get", "remote.origin.url"], in: mine).output.contains("example.invalid"),
                "control: plain git follows the include")
        for args in [["config", "--get", "remote.origin.url"], ["config", "--get-regexp", #"remote\..*\.url"#]] {
            let result = try await GitRunner(executable: git).run(args, in: mine, timeout: 60)
            #expect(!result.ok && !result.stdout.contains("example.invalid"), "\(args): \(result.stdout)")
        }
    }

    // MARK: h3-sdk-int-3: a remote's URL is read under the profile (the supervisor's decision)

    /// Protects `isInertQuery` without `remote` (`HostGitSDKProfile.inertQueryVerbs`): every `remote` form runs under
    /// the profile, whose rendered config never holds the repository's includes. `mine`'s config includes `other`'s,
    /// which defines `remote.origin.url` with made-up credentials: plain git (the control) prints that URL for
    /// `remote get-url origin`, and `remote` itself has no `--no-includes`. Through the runner, `remote get-url origin`
    /// and `remote -v` see no remote, and `TransferGitProbe.repoIdentity` (TransferGit.swift, the second of the three call
    /// sites) has no normalized remote; an honest remote (in the repository's own config) is still seen by both. Fails on
    /// the code before (`remote` read forms were inert, so ran as plain git and printed the included URL).
    @Test func remoteReadsRunUnderTheProfileAndNeverSeeAnIncludedRemote() async throws {
        #if DEBUG
        for call in [["remote"], ["remote", "-v"], ["remote", "get-url", "origin"], ["remote", "get-url", "--push", "o"]] {
            #expect(!HostGitHardening.isInertQuery(verb: "remote", arguments: Array(call.dropFirst())), "\(call)")
        }
        guard let git = r5Git() else { return }
        let root = try r5Temporary()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let other = root + "/other"
        let mine = root + "/mine"
        let honest = root + "/honest"
        let included = "https://made-up-user:made-up-token@example.invalid/other.git"
        try r5Repository(git, at: other)
        try r5Run(git, ["remote", "add", "origin", included], in: other)
        try r5Repository(git, at: mine)
        let mineConfig = try String(contentsOfFile: mine + "/.git/config", encoding: .utf8)
        try r5Write(mineConfig + "[include]\n\tpath = \(other)/.git/config\n", to: mine + "/.git/config")
        #expect(try r5Run(git, ["remote", "get-url", "origin"], in: mine).output.contains("made-up-token"),
                "control: plain git's remote read follows the include")
        try r5Repository(git, at: honest)
        try r5Run(git, ["remote", "add", "origin", "https://example.invalid/honest.git"], in: honest)

        try await r5WithFixtures(root) {
            let runner = GitRunner(executable: git)
            let url = try await runner.run(["remote", "get-url", "origin"], in: mine, timeout: 60)
            #expect(!url.ok && !url.stdout.contains("example.invalid"), "\(url.stdout)")
            #expect(!url.stderr.contains("made-up"))
            let listed = try await runner.run(["remote", "-v"], in: mine, timeout: 60)
            #expect(!listed.stdout.contains("example.invalid"), "\(listed.stdout)")
            let identity = try await TransferGitProbe(git: runner).repoIdentity(rootPath: mine)
            #expect(identity.normalizedRemote == nil)

            let honestURL = try await runner.run(["remote", "get-url", "origin"], in: honest, timeout: 60)
            #expect(honestURL.ok && honestURL.stdout.contains("https://example.invalid/honest.git"))
            #expect(try await runner.run(["remote", "-v"], in: honest, timeout: 60).stdout.contains("honest.git"))
            let honestIdentity = try await TransferGitProbe(git: runner).repoIdentity(rootPath: honest)
            #expect(honestIdentity.normalizedRemote == "example.invalid/honest")
        }
        #endif
    }
}

// MARK: - Helpers (this file only)

private func r5Prepare(
    _ args: [String], cwd: String = NSTemporaryDirectory(), version: String? = "2.56.0", caller: [String: String] = [:],
    inherited: [String: String] = ["PATH": "/usr/bin:/bin"], profileCommonDirectory: String? = nil,
    commonDirectory: String? = nil
) -> Result<(arguments: [String], environment: [String: String]), HostGitSDKRefusal> {
    HostGitHardening.prepare(
        args: args, callerEnvironment: caller, inheritedEnvironment: inherited, cwd: cwd, gitVersion: version,
        profileCommonDirectory: profileCommonDirectory, requiredFilters: [], commonDirectory: commonDirectory)
}

/// The location the runner would find from `cwd`; nil when there is none or it is refused.
private func r5Location(_ cwd: String) -> (workTree: String?, gitDirectory: String, commonDirectory: String)? {
    if case .success(let found) = HostGitHardening.location(cwd: cwd, args: ["status"]) { return found }
    return nil
}

/// The string literals between `marker` and the next line holding only `]` (the app's list), sorted.
private func r5Literals(in source: String, after marker: String) -> [String] {
    guard let start = source.range(of: marker) else { return [] }
    let rest = source[start.upperBound...]
    let end = rest.range(of: "\n    ]")?.lowerBound ?? rest.endIndex
    var literals: [String] = []
    var current: String?
    for character in rest[..<end] {
        if character == "\"" {
            if let finished = current { literals.append(finished) }
            current = current == nil ? "" : nil
        } else if current != nil {
            current?.append(character)
        }
    }
    return literals.sorted()
}

/// A fresh folder under the temporary directory, by its resolved path.
private func r5Temporary() throws -> String {
    let path = (NSTemporaryDirectory() as NSString).appendingPathComponent("hostgit-r5-\(UUID().uuidString)")
    try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    return HostGitHardening.canonicalPath(path) ?? path
}

private func r5Write(_ text: String, to path: String) throws {
    try Data(text.utf8).write(to: URL(fileURLWithPath: path))
}

/// A main checkout's `.git` made by hand (no git): `HEAD` on `main`, `objects`, `refs/heads`. Returns `<repo>/.git`.
private func r5HandmadeRepository(at repo: String) throws -> String {
    let manager = FileManager.default
    try manager.createDirectory(atPath: repo + "/.git/objects", withIntermediateDirectories: true)
    try manager.createDirectory(atPath: repo + "/.git/refs/heads", withIntermediateDirectories: true)
    try r5Write("ref: refs/heads/main\n", to: repo + "/.git/HEAD")
    return repo + "/.git"
}

/// The machine's git for direct runs; nil when there is none.
private func r5Git() -> String? {
    ["/usr/bin/git", "/usr/local/bin/git", "/opt/homebrew/bin/git"].first {
        FileManager.default.isExecutableFile(atPath: $0)
    }
}

/// git started directly (not through the runner), with no system or global config.
@discardableResult
private func r5Run(_ git: String, _ args: [String], in cwd: String) throws -> (status: Int32, output: String) {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: git)
    process.arguments = args
    process.currentDirectoryURL = URL(fileURLWithPath: cwd)
    process.environment = [
        "PATH": "/usr/bin:/bin", "HOME": cwd, "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null",
        "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t", "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@t",
        "GIT_TERMINAL_PROMPT": "0",
    ]
    let output = Pipe()
    process.standardOutput = output
    process.standardError = FileHandle.nullDevice
    try process.run()
    let data = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return (process.terminationStatus, String(decoding: data, as: UTF8.self))
}

/// A repository on `main` made with plain git, with a local identity (the profile carries `user.*`).
private func r5Repository(_ git: String, at path: String) throws {
    try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    try r5Run(git, ["init", "-q", "-b", "main", path], in: path)
    try r5Run(git, ["config", "user.name", "t"], in: path)
    try r5Run(git, ["config", "user.email", "t@t"], in: path)
}

#if DEBUG
/// Runs `body` with the builder's listing of the user's files on an empty global file and git's default user files
/// below an empty folder of the test (never the real user's).
private func r5WithFixtures(_ root: String, _ body: () async throws -> Void) async throws {
    let empty = root + "/fixture-global"
    if !FileManager.default.fileExists(atPath: empty) { try r5Write("", to: empty) }
    try await HostGitSDKProfile.$testUserGlobalConfig.withValue(empty) {
        try await HostGitSDKProfile.$testConfigHome.withValue(root + "/fixture-config-home") {
            try await body()
        }
    }
}
#endif

extension Result {
    fileprivate var successValue: Success? {
        if case .success(let value) = self { return value }
        return nil
    }

    fileprivate var failureValue: Failure? {
        if case .failure(let error) = self { return error }
        return nil
    }
}
#endif
