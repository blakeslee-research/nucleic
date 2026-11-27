import Foundation
import Testing

@testable import NucleicCore

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

// Round 6e, worker E1 (`.orchestra-notes/h3-6e-e1.md`): the runner's and the rule's part of the second fix round, from
// review A1 of round 6d (`.orchestra-notes/h3-6d-review-a1.md`), A2-5 and A2-6 (`h3-6d-review-a2.md`) and B5
// (`h3-6d-review-b.md`).
// - `RoundSixERuleTests`: no process (the rule, the texts, the notice key, the user-program parse, the byte helpers).
// - `RoundSixERunnerTests`: the app runner with a recording `git` (logs its argv, runs an optional action, then the real
//   git) in throwaway repositories, each test in its own data root, trust snapshot and log capture.
// Each test names the code it protects and says whether it would fail on the code before this round.

// MARK: - The rule, pure

@Suite("Round 6e: the hardening rule")
struct RoundSixERuleTests {
    private static let userKey = "/nucleic-tests/user/id_ed25519.pub"

    private static let found = HostGitHardening.SigningDefaultPrograms(
        gpg: "/nucleic-tests/bin/gpg", gpgsm: "/nucleic-tests/bin/gpgsm", sshKeygen: "/nucleic-tests/bin/ssh-keygen")

    private static func plan(
        _ arguments: [String] = ["commit", "-m", "x"], caller: [String: String] = [:], user: [(String, String)],
        repository: Set<String> = [], defaults: HostGitHardening.SigningDefaultPrograms = found
    ) -> HostGitHardening.SigningPlan {
        var programs = HostGitUserPrograms.none
        programs.signing = user.map { HostGitKeyValue(key: $0.0, value: $0.1) }
        programs.repositorySigning = HostGitRepositorySigning(names: repository, exemptEntries: [])
        return HostGitHardening.signingPlan(
            arguments: arguments, callerEnvironment: caller, userPrograms: programs, keepsRepositoryPrograms: false,
            defaultPrograms: defaults)
    }

    // MARK: Item 1, signing (review A1, S1-1)

    /// A user who signs with a GLOBAL key (openpgp, ssh or x509, git's default program on the PATH) keeps a signed commit
    /// whatever program key the repository's config NAMES (`gpg.program`, `gpg.ssh.program`, `gpg.ssh.defaultKeyCommand`,
    /// `gpg.x509.program`), and whether it names `user.signingKey` (the key-lost path: the openpgp user without a key
    /// still signs with the committer identity's key; the user with a key signs with it, told `global-key`). Round 6d
    /// answered `unsigned` with the fallback for every one of these rows but the user-key one (`programLost`,
    /// `keyLost`). Protects `HostGitHardening.signingPlan`.
    @Test func repositoryNamesNeverTurnOffAGlobalKeySigner() {
        let key = Self.userKey
        typealias Row = (name: String, user: [(String, String)], repository: Set<String>,
                         expected: HostGitHardening.SigningPlan)
        let rows: [Row] = [
            ("openpgp, gpg.program", [("commit.gpgsign", "true"), ("user.signingkey", key)], ["gpg.program"],
             .init(decision: .signed(key: key), fallback: false, noticeDetail: nil)),
            ("ssh, gpg.ssh.program", [("commit.gpgsign", "true"), ("gpg.format", "ssh"), ("user.signingkey", key)],
             ["gpg.ssh.program"], .init(decision: .signed(key: key), fallback: false, noticeDetail: nil)),
            ("ssh, gpg.ssh.defaultKeyCommand",
             [("commit.gpgsign", "true"), ("gpg.format", "ssh"), ("user.signingkey", key)],
             ["gpg.ssh.defaultkeycommand"], .init(decision: .signed(key: key), fallback: false, noticeDetail: nil)),
            ("x509, gpg.x509.program", [("commit.gpgsign", "true"), ("gpg.format", "x509"), ("user.signingkey", key)],
             ["gpg.x509.program"], .init(decision: .signed(key: key), fallback: false, noticeDetail: nil)),
            ("key lost: openpgp without a key, user.signingkey", [("commit.gpgsign", "true")], ["user.signingkey"],
             .init(decision: .signedWithDefaultKey, fallback: false, noticeDetail: nil)),
            ("the user's key, user.signingkey", [("commit.gpgsign", "true"), ("user.signingkey", key)],
             ["user.signingkey"], .init(decision: .signed(key: key), fallback: false, noticeDetail: "global-key")),
            ("every name at once", [("commit.gpgsign", "true"), ("gpg.format", "ssh"), ("user.signingkey", key)],
             ["gpg.program", "gpg.openpgp.program", "gpg.ssh.program", "gpg.ssh.defaultkeycommand", "gpg.x509.program"],
             .init(decision: .signed(key: key), fallback: false, noticeDetail: nil)),
        ]
        for row in rows {
            let named = Self.plan(user: row.user, repository: row.repository)
            #expect(named == row.expected, "\(row.name)")
            // The decision is the one without any repository name: the names choose at most the notice's wording.
            #expect(named.decision == Self.plan(user: row.user).decision, "\(row.name)")
            #expect(!named.fallback, "\(row.name)")
        }
    }

    /// The fallback of round 6e: only where the commit would fail under the user's own settings and the caller's. ssh
    /// with no key and no default-key command (`no-key`; a caller's counted command counts), no program for the format
    /// (named nowhere and git's default not found, or named empty: `no-program`; x509 without `gpgsm`), the wording
    /// `unsigned` when the repository names a key or a program of the format; signing the caller turns on is never
    /// turned off. Before this round `no-key` and `no-program` did not exist (an ssh signer with nothing anywhere had
    /// `signedWithDefaultKey`, and git failed). Protects `signingPlan`'s `failure`.
    @Test func theFallbackIsOnlyForACommitThatWouldFail() {
        let ssh = [("commit.gpgsign", "true"), ("gpg.format", "ssh")]
        #expect(Self.plan(user: ssh) == .init(decision: .unsigned, fallback: true, noticeDetail: "no-key"))
        #expect(Self.plan(user: ssh, repository: ["user.signingkey"]).noticeDetail == "unsigned")
        #expect(Self.plan(user: ssh, repository: ["gpg.ssh.defaultkeycommand"]).noticeDetail == "unsigned")
        #expect(!Self.plan(user: ssh + [("gpg.ssh.defaultkeycommand", "ssh-add -L")]).fallback)
        #expect(!Self.plan(caller: count([("gpg.ssh.defaultKeyCommand", "ssh-add -L")]), user: ssh).fallback)
        #expect(Self.plan(user: ssh + [("gpg.ssh.defaultkeycommand", "")]).noticeDetail == "no-key")
        let x509 = [("commit.gpgsign", "true"), ("gpg.format", "x509"), ("user.signingkey", Self.userKey)]
        let noGpgsm = HostGitHardening.SigningDefaultPrograms(gpg: "/nucleic-tests/bin/gpg", gpgsm: nil, sshKeygen: nil)
        #expect(Self.plan(user: x509, defaults: noGpgsm)
            == .init(decision: .unsigned, fallback: true, noticeDetail: "no-program"))
        #expect(!Self.plan(user: x509 + [("gpg.x509.program", "/nucleic-tests/user/gpgsm")], defaults: noGpgsm).fallback)
        #expect(Self.plan(user: [("commit.gpgsign", "true"), ("gpg.program", "")]).noticeDetail == "no-program")
        // The caller's later `gpg.program` names the openpgp program (d1 pins `gpg.openpgp.program` after `gpg.program`;
        // the caller's `-c` comes after both).
        #expect(!Self.plan(["-c", "gpg.program=/nucleic-tests/caller/gpg", "commit", "-m", "x"],
                           user: [("commit.gpgsign", "true")], defaults: .notLookedUp).fallback)
        // Signing turned on by the caller is not turned off here (d2 could not beat its `-c`).
        #expect(!Self.plan(["-c", "commit.gpgsign=true", "commit", "-m", "x"], user: ssh).fallback)
    }

    /// The pins and the answer agree in the argv `prepare` builds: a global-key signer whose repository names its own
    /// program keeps `commit.gpgSign=true`, the user's key and the default program found on the call's PATH (row d1);
    /// with no default program on that PATH and none named, the commit is made unsigned (`commit.gpgSign=false`). Round
    /// 6d pinned `commit.gpgSign=false` for the first. Protects `prepare`'s one lookup of `SigningDefaultPrograms` for d1
    /// and the plan.
    @Test func pinsFollowTheAnswerForAGlobalKeySigner() throws {
        let bin = try E6Scratch()
        defer { bin.remove() }
        for name in ["gpg", "gpgsm", "ssh-keygen"] { try bin.executable(name) }
        var programs = HostGitUserPrograms.none
        programs.signing = [("commit.gpgsign", "true"), ("gpg.format", "ssh"), ("user.signingkey", Self.userKey)]
            .map { HostGitKeyValue(key: $0.0, value: $0.1) }
        programs.repositorySigning = HostGitRepositorySigning(
            names: ["gpg.ssh.program", "user.signingkey"], exemptEntries: [])
        let pins = try lastValues(prepared(e6Request(["commit", "-m", "x"], programs: programs, path: bin.path)))
        #expect(pins["commit.gpgsign"] == "true")
        #expect(pins["user.signingkey"] == Self.userKey)
        #expect(pins["gpg.ssh.program"].map { HostPathBytes.lastComponent($0) } == "ssh-keygen")
        let empty = try lastValues(prepared(e6Request(["commit", "-m", "x"], programs: programs, path: "")))
        #expect(empty["commit.gpgsign"] == "false")
        #expect(empty["gpg.ssh.program"] == "")
    }

    // MARK: Item 2, the once-only notice key (review A1, S3-5)

    /// A `signingSkipped` `global-key` no longer hides a later `unsigned` in the same repository (each detail shows
    /// once), and a detail repeated never shows twice. Before this round the key was `once␟<repository>␟<kind>`, so the
    /// second notice never showed. Protects `HostGitNotices.noticeKey`.
    @Test func eachSigningCauseIsToldOnce() {
        let capture = HostGitLogCapture(now: { Date(timeIntervalSince1970: 2_000_000) })
        let common = "/nucleic-tests/e6/project/.git"
        func notice(_ detail: String) -> HostGitNotice {
            HostGitNotice(kind: .signingSkipped, commonDirectory: common, workTree: nil, redactedKeys: [], verb: "commit",
                          detail: detail)
        }
        HostGitNotices.$testCapture.withValue(capture) {
            HostGitNotices.post(notice("global-key"))
            HostGitNotices.post(notice("unsigned"))
            HostGitNotices.post(notice("global-key"))
            HostGitNotices.post(notice("unsigned"))
            HostGitNotices.post(notice("no-key"))
        }
        #expect(capture.notices.map { $0.detail ?? "" } == ["global-key", "unsigned", "no-key"])
    }

    // MARK: Item 3, the autostash gate's verbs (review A1, S2-1)

    /// Every form of `merge`, `rebase`, `cherry-pick`, `revert` and `am` is gated but a lone `--quit`, and every `pull`
    /// and `commit`; `checkout`, every `reset`, every `stash` are not. Before this round `cherry-pick -e`, `revert -e`,
    /// `rebase -r` and every starting form passed (they apply an autostash through a child `git commit`), and the
    /// `--quit` forms were gated. Protects `HostGitArgs.isAutostashGated`.
    @Test func theGateCoversEveryFormButALoneQuit() {
        let gated: [[String]] = [
            ["merge", "topic"], ["merge", "--abort"], ["merge", "--continue"], ["merge", "--quit", "topic"],
            ["merge", "--qui"], ["pull", "--quit"], ["commit", "-m", "x"], ["cherry-pick", "-e", "abc"],
            ["cherry-pick", "--edit", "abc"], ["cherry-pick", "abc"], ["revert", "-e", "abc"], ["revert", "abc"],
            ["rebase", "-r", "main"], ["rebase", "--rebase-merges", "main"], ["rebase", "--end-of-options", "main"],
            ["rebase", "--abort"], ["rebase", "--quit", "--abort"], ["am", "mbox"], ["am", "--abort"],
            ["-c", "a.b=c", "cherry-pick", "-x", "abc"],
        ]
        let open: [[String]] = [
            ["merge", "--quit"], ["rebase", "--quit"], ["cherry-pick", "--quit"], ["revert", "--quit"], ["am", "--quit"],
            ["-c", "a.b=c", "merge", "--quit"], ["reset", "--merge"], ["reset", "--hard", "HEAD"], ["reset", "--keep"],
            ["reset", "--soft", "HEAD~1"], ["reset", "HEAD"], ["checkout", "main"], ["stash", "push"], ["stash", "pop"],
            ["status"],
        ]
        for args in gated { #expect(GitRunner.HostGitTestHooks.autostashGated(args), "\(args)") }
        for args in open { #expect(!GitRunner.HostGitTestHooks.autostashGated(args), "\(args)") }
    }

    // MARK: Item 4, the `packed-refs` search (review A1, S3-8)

    #if !os(Windows)
    /// The chunked search finds `<oid> MERGE_AUTOSTASH` whatever byte a chunk boundary falls on (inside the oid, on the
    /// space, inside the name, on the newline), finds it on a last line without a newline, and never matches what the
    /// line rule refuses (a second space before the name, a longer name, a CR, the name without a space, a peeled line).
    /// The answers are round 6d's (`names(line)`: the bytes after a line's first space equal the name). New code (the
    /// search did not exist before). Protects `HostGitAutostash.PackedRefsScan`.
    @Test func packedRefsSearchReadsLinesAcrossChunks() {
        let oid = String(repeating: "a", count: 40)
        let text = "# pack-refs with: peeled fully-peeled \n\(oid) refs/heads/main\n\(oid) MERGE_AUTOSTASH\n^\(oid)\n"
        let bytes = Array(text.utf8)
        for cut in 0...bytes.count {
            let chunks = [Array(bytes[..<cut]), Array(bytes[cut...])]
            #expect(GitRunner.HostGitTestHooks.packedRefsNameTheAutostash(chunks), "cut at \(cut)")
        }
        // One byte at a time.
        #expect(GitRunner.HostGitTestHooks.packedRefsNameTheAutostash(bytes.map { [$0] }))
        // The last line without a newline.
        #expect(GitRunner.HostGitTestHooks.packedRefsNameTheAutostash([Array("\(oid) MERGE_AUTOSTASH".utf8)]))
        for line in ["\(oid) x MERGE_AUTOSTASH", "\(oid) MERGE_AUTOSTASHX", "\(oid) MERGE_AUTOSTASH\r", "MERGE_AUTOSTASH",
                     "\(oid) merge_autostash", "\(oid) refs/MERGE_AUTOSTASH", "^\(oid) MERGE_AUTOSTAS"] {
            let lineBytes = Array((line + "\n").utf8)
            for cut in 0...lineBytes.count {
                #expect(!GitRunner.HostGitTestHooks.packedRefsNameTheAutostash(
                    [Array(lineBytes[..<cut]), Array(lineBytes[cut...])]), "\(line) cut at \(cut)")
            }
        }
        #expect(!GitRunner.HostGitTestHooks.packedRefsNameTheAutostash([]))
    }
    #endif

    // MARK: Item 4, the texts (review B, B5; review A1, S3-3)

    /// M16 names the folder to act in by its last component, escaped and bounded, and leads with `git merge --quit`:
    /// a folder name holding a newline, an escape sequence and a right-to-left override reaches neither the refusal nor
    /// the banner raw, and no path does. Before this round M16 named no folder and led with `--continue` and `--abort`.
    /// Protects `HostGitRefusal.autostashText`, `autostashPlace` and the banner's use of the notice's work tree.
    @Test func autostashTextNamesTheFolderSafely() throws {
        let hostile = "/Users/someone/code/evil\nname\u{1B}[31m\u{202E}txt"
        let refusal = HostGitRefusal.autostashPresent(verb: "commit", repositoryHash: "0123abcd", folder: hostile)
        let banner = try #require(HostGitNoticeTexts.text(
            HostGitNotice(kind: .autostashPresent, commonDirectory: "/nucleic-tests/e6/.git", workTree: hostile,
                          redactedKeys: [], verb: "commit", detail: nil),
            subject: "\u{201C}Demo\u{201D}", ownTools: ""))
        // Round 6h (H3-D159): the commands are for the chat's agent, right after the fixed lead.
        let lead = HostGitRefusal.agentCommandLead
        for text in [refusal.description, banner] {
            // No path may appear. Round 6h: every backticked span right after the agent lead is removed first.
            let withoutAgentCommands = HostGitTypesTests.withoutAgentCommandSpans(text)
            for raw in ["\n", "\u{1B}", "\u{202E}", "/", "someone"] {
                #expect(!withoutAgentCommands.contains(raw), "\(raw.unicodeScalars.map { $0.value })")
            }
            #expect(text.contains("evil"))
            let quit = try #require(text.range(of: "\(lead)`git merge --quit`"))
            let rebase = try #require(text.range(of: "\(lead)`git rebase --quit`"))
            #expect(quit.lowerBound < rebase.lowerBound)
            #expect(!text.contains("update-ref"))
        }
        let plain = HostGitRefusal.autostashPresent(verb: "merge", repositoryHash: "0123abcd", folder: "/r/project/repo")
        // Round 6i (class T): the place words come from the product's own `autostashPlace` ("ask the agent of the chat that
        // works in the folder “repo”"), followed by one space and the fixed lead. Round 6k (class T, RJ5-7, M16''): the
        // place is followed by a comma and one space ("…, working in the folder “repo”, " then the lead).
        let place = HostGitRefusal.autostashPlace("/r/project/repo")
        #expect(place.contains("the folder \u{201C}repo\u{201D}"), "\(place)")
        #expect(plain.description.contains("\(place), \(lead)`git merge --quit`"))
        // A name longer than the bound is cut.
        let long = HostGitRefusal.autostashText(verb: "merge", subject: "this repository",
                                                folder: "/r/" + String(repeating: "n", count: 500))
        #expect(!long.contains(String(repeating: "n", count: 61)))
    }

    /// M31b: the change found before the spawn says git never ran, refusal and banner alike (detail `before-spawn`);
    /// the after-call text is unchanged. Before this round the before-spawn case said "replaced while git ran".
    /// Protects `setupDestinationReplacedText(_:beforeSpawn:)` and the banner's detail.
    @Test func setupReplacedBeforeTheSpawnSaysGitNeverRan() {
        for verb in HostGitSetupVerb.allCases {
            let before = HostGitRefusal.setupDestinationReplaced(verb, repositoryHash: nil, beforeSpawn: true).description
            #expect(before.contains("before git started") && !before.contains("while git ran"))
            let after = HostGitRefusal.setupDestinationReplaced(verb, repositoryHash: nil).description
            #expect(after.contains("while git ran"))
            let banner = HostGitNoticeTexts.text(
                HostGitNotice(kind: .setupReplaced, commonDirectory: nil, workTree: "/nucleic-tests/e6/x", redactedKeys: [],
                              verb: verb.rawValue, detail: HostGitRefusal.setupBeforeSpawnDetail),
                subject: "this repository", ownTools: "")
            #expect(banner == before)
        }
    }

    // MARK: Item 5, `parse` (review A1, S2-2)

    /// A `local` or `worktree` record counts only when its origin is the repository's own `config` or
    /// `config.worktree` (by bytes): for an exempt repository an included file's `user.signingkey` never reaches the
    /// exempt entries (so never `-S<key>`) nor the names, and an included file's LFS filter does not make the repository
    /// define LFS. Before this round every record of those scopes was kept, whatever its origin. Protects
    /// `HostGitUserProgramCache.parse`.
    @Test func parseKeepsOnlyTheRepositorysOwnFiles() {
        let common = "/nucleic-tests/e6/exempt/.git"
        let location = HostGitLocation(
            workTree: "/nucleic-tests/e6/exempt", gitDirectory: common, commonDirectory: common, isLinkedWorktree: false)
        let trust = HostGitTrustSnapshot(
            recordedCommonDirectories: [common], agentWritableRoots: ["/nucleic-tests/e6/agents"],
            exemptCommonDirectories: [common])
        #expect(trust.keepsRepositoryPrograms(commonDirectory: common))
        func record(_ scope: String, _ origin: String, _ key: String, _ value: String) -> String {
            "\(scope)\u{0}file:\(origin)\u{0}\(key)\n\(value)\u{0}"
        }
        let included = "/nucleic-tests/e6/agents/project/agent.cfg"
        let output = record("local", common + "/config", "commit.gpgsign", "true")
            + record("local", included, "user.signingkey", "/nucleic-tests/e6/agents/agent-key")
            + record("local", included, "filter.lfs.process", "git-lfs filter-process")
            + record("worktree", common + "/config.worktree", "tag.gpgsign", "true")
            + record("worktree", included, "gpg.program", "/nucleic-tests/e6/agents/fake-gpg")
            // The repository's own file's name with a combining mark after its last letter: another file's bytes.
            + record("local", common + "/config\u{0301}", "gpg.format", "ssh")
        let programs = HostGitUserProgramCache.parse(zOutput: output, location: location, trust: trust)
        #expect(programs.repositorySigning.exemptEntries.map(\.key) == ["commit.gpgsign", "tag.gpgsign"])
        #expect(programs.repositorySigning.names == ["commit.gpgsign", "tag.gpgsign"])
        #expect(!programs.repositoryDefinesLFS)
        let own = HostGitUserProgramCache.parse(
            zOutput: record("local", common + "/config", "filter.lfs.process", "git-lfs filter-process"),
            location: location, trust: trust)
        #expect(own.repositoryDefinesLFS)
    }

    // MARK: Item 7 (review A1, S3-7, S5; review A2, A2-6)

    /// git applies every `-C` before it resolves `--git-dir` and `--work-tree` (2.47.3: `--git-dir=.git -C sub` is
    /// `sub/.git`), so the rule joins them after the loop: the call's own location passes, the folder above is refused.
    /// Before this round `--git-dir=.git -C sub` was joined with the folder before `-C` and refused (a false refusal).
    /// Protects `leadingLocationMismatch`.
    @Test func leadingGitDirIsJoinedAfterEveryC() throws {
        let scratch = try E6Scratch()
        defer { scratch.remove() }
        let outer = scratch.path + "/outer"
        for folder in [outer + "/.git", outer + "/sub/.git"] {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        }
        let sub = HostGitLocation(workTree: outer + "/sub", gitDirectory: outer + "/sub/.git",
                                  commonDirectory: outer + "/sub/.git", isLinkedWorktree: false)
        func refused(_ args: [String]) -> String? {
            switch HostGitHardening.prepare(e6Request(args, location: sub, cwd: outer)) {
            case .success: return nil
            case .failure(.verbRefusedInProfile(let argument)): return argument
            case .failure(let other): return "other: \(other)"
            }
        }
        #expect(refused(["--git-dir=.git", "-C", "sub", "status"]) == nil)
        #expect(refused(["-C", "sub", "--git-dir=.git", "status"]) == nil)
        #expect(refused(["--git-dir", ".git", "--work-tree=.", "-C", "sub", "status"]) == nil)
        #expect(refused(["--git-dir=.git", "status"]) == "--git-dir")
        #expect(refused(["--work-tree=.", "status"]) == "--work-tree")
    }

    /// A PATH entry is normalised by bytes: `<dir>/x/\u{301}y/..` is `<dir>/x` to the kernel (the mark belongs to the
    /// piece after the `/`). Before this round the cut at grapheme clusters made `x/\u{301}y` one piece, which `..`
    /// removed, giving `<dir>`. A `..` at `/` stays at `/`, as the kernel has it. Protects
    /// `HostGitExecutablePaths.standardized`.
    @Test func searchPathEntriesAreNormalisedByBytes() throws {
        let scratch = try E6Scratch()
        defer { scratch.remove() }
        try FileManager.default.createDirectory(atPath: scratch.path + "/x", withIntermediateDirectories: true)
        let none = HostGitTrustSnapshot(recordedCommonDirectories: [], agentWritableRoots: [], exemptCommonDirectories: [])
        let entries = HostGitExecutables.filteredSearchPath(scratch.path + "/x/\u{301}y/..", trust: none)
        #expect(entries.map { Array($0.utf8) } == [Array((scratch.path + "/x").utf8)])
        let climbing = HostGitExecutables.filteredSearchPath("/.." + scratch.path + "/x", trust: none)
        #expect(climbing.map { Array($0.utf8) } == [Array((scratch.path + "/x").utf8)])
    }

    /// A caller's own `--ref-format` that is not `files`, its valueless form, and `--no-ref-format` (which falls back to
    /// `GIT_DEFAULT_REF_FORMAT` and `init.defaultRefFormat`) are refused for `init` and `clone`; `--ref-format=files`
    /// passes; `GIT_DEFAULT_REF_FORMAT` is absent from the environment whoever sets it. Before this round all of them
    /// passed and the variable reached git. Protects `refFormat` in `undoingOptions` and `absentKeys`.
    @Test func refFormatCannotBeUndoneAndItsVariableNeverReachesGit() throws {
        for (verb, tail) in [("init", ["-q"]), ("clone", ["https://example.invalid/x.git", "/nucleic-tests/e6/dst"])] {
            for option in [["--ref-format=reftable"], ["--ref-format", "reftable"], ["--ref-format=REFTABLE"]] {
                #expect(refusedNoLocation([verb] + option + tail) == "\(verb) --ref-format", "\(verb) \(option)")
            }
            #expect(refusedNoLocation([verb, "--ref-format=files", "--no-ref-format"] + tail) == "\(verb) --no-ref-format")
            #expect(refusedNoLocation([verb, "--ref-format=files"] + tail) == nil)
            let sources: [([String: String], [String: String])] = [
                (["GIT_DEFAULT_REF_FORMAT": "reftable"], [:]), ([:], ["GIT_DEFAULT_REF_FORMAT": "reftable"]),
            ]
            for (caller, inherited) in sources {
                let request = e6Request([verb] + tail, location: nil, cwd: "/nucleic-tests/e6", caller: caller,
                                        inherited: inherited)
                #expect(try prepared(request).environment["GIT_DEFAULT_REF_FORMAT"] == nil, "\(verb)")
            }
        }
        #expect(HostGitHardening.refFormatOptionIntroduced == HostGitVersion(major: 2, minor: 44, patch: 0))
        #expect(HostGitHardening.filesRefFormatFlag == "--ref-format=files")
    }

    /// S3-9: `remote.*.proxy` and `remote.*.proxyauthmethod` are exempt-only keys (still never carried for any other
    /// location). Before this round they were not on `exemptOnly`. Protects `HostGitProfileKeys.exemptOnly`.
    @Test func remoteProxyIsAnExemptOnlyKey() {
        #expect(HostGitProfileKeys.exemptOnly.contains("remote.*.proxy"))
        #expect(HostGitProfileKeys.exemptOnly.contains("remote.*.proxyauthmethod"))
        #expect(HostGitProfileKeys.neverCarried.contains("remote.*.proxy"))
        #expect(HostGitProfileKeys.neverCarried.contains("remote.*.proxyauthmethod"))
    }
}

// MARK: - The runner, real git

@Suite("Round 6e: the hardened runner")
struct RoundSixERunnerTests {
    // MARK: Item 3, the autostash gate (review A1, S2-1)

    /// Another worker of this round ends the app's own merges with `reset --merge` while an autostash may exist: the gate
    /// lets it through, and git only stores the autostash (it is in the stash list afterwards), never applies it
    /// (`marker.txt` absent). Not a new behaviour (round 6d did not gate `reset` either): it pins what that worker relies
    /// on. Protects `HostGitArgs.isAutostashGated`'s `reset`.
    @Test func resetMergePassesTheAutostashGate() async throws {
        let f = try E6Fixture()
        defer { f.cleanup() }
        let stash = try f.plantableStash()
        let head = try f.plain(["rev-parse", "HEAD"]).out
        try head.write(toFile: f.common + "/MERGE_HEAD", atomically: true, encoding: .utf8)
        try "\(stash)\n".write(toFile: f.common + "/MERGE_AUTOSTASH", atomically: true, encoding: .utf8)
        let result = try await f.scope { try await f.runner.run(["reset", "--merge"], in: f.repo) }
        #expect(result.ok, "\(result.stderr)")
        #expect(f.calls(verb: "reset").count == 1)
        #expect(!FileManager.default.fileExists(atPath: f.repo + "/marker.txt"))
        #expect(!FileManager.default.fileExists(atPath: f.common + "/MERGE_AUTOSTASH"))
        #expect(try f.plain(["stash", "list"]).out.contains("autostash"))
    }

    /// A lone `merge --quit` passes the gate and only stores the autostash; a starting `cherry-pick -e` (which applies it
    /// through a child `git commit`) is refused with M16 before any spawn. Before this round `merge --quit` was refused
    /// and `cherry-pick -e` ran, and git applied the stash. Protects `HostGitArgs.isAutostashGated`.
    @Test func aLoneQuitPassesAndAStartingCherryPickIsRefused() async throws {
        let f = try E6Fixture()
        defer { f.cleanup() }
        try f.prepareSideBranch()
        let stash = try f.plantableStash()
        try "\(stash)\n".write(toFile: f.common + "/MERGE_AUTOSTASH", atomically: true, encoding: .utf8)
        let hash = HostGitNotices.repositoryHash(commonDirectory: f.common)
        var thrown: HostGitRefusal?
        do {
            _ = try await f.scope { try await f.runner.run(["cherry-pick", "-e", "side"], in: f.repo) }
            Issue.record("expected M16 for cherry-pick -e")
        } catch let refusal as HostGitRefusal {
            thrown = refusal
        }
        #expect(thrown == .autostashPresent(verb: "cherry-pick", repositoryHash: hash, folder: f.repo))
        #expect(f.calls(verb: "cherry-pick").isEmpty)
        #expect(!FileManager.default.fileExists(atPath: f.repo + "/marker.txt"))

        let quit = try await f.scope { try await f.runner.run(["merge", "--quit"], in: f.repo) }
        #expect(quit.ok, "\(quit.stderr)")
        #expect(f.calls(verb: "merge").count == 1)
        #expect(!FileManager.default.fileExists(atPath: f.repo + "/marker.txt"))
        #expect(!FileManager.default.fileExists(atPath: f.common + "/MERGE_AUTOSTASH"))
        #expect(try f.plain(["stash", "list"]).out.contains("autostash"))
    }

    // MARK: Item 4, what the look cannot read; the folder; the chunk boundary (review A1, S3-2, S3-8; review B, B5)

    /// What the gate's look cannot read is a location refusal, not M16: a `rebase-merge` that is a file, a
    /// `packed-refs` that is a link (`linkBelowRoot`); a loose `MERGE_AUTOSTASH` is still M16's `merge`. Before this round
    /// the first two were the autostash codes `rebase-merge` and `unreadable`, refused with M16's text ("a merge or rebase
    /// started outside Nucleic is still in progress"). Protects `HostGitAutostash.find` and the gate's `switch`.
    @Test func whatTheLookCannotReadIsALocationRefusal() throws {
        let f = try E6Fixture()
        defer { f.cleanup() }
        let location = HostGitLocation(workTree: f.repo, gitDirectory: f.common, commonDirectory: f.common,
                                       isLinkedWorktree: false)
        #expect(GitRunner.HostGitTestHooks.autostashLook(location) == nil)
        try "not a folder\n".write(toFile: f.common + "/rebase-merge", atomically: true, encoding: .utf8)
        let state = try #require(GitRunner.HostGitTestHooks.autostashLook(location))
        #expect(state.code == "unreadable-rebase-merge" && state.refusal == .linkBelowRoot)
        try FileManager.default.removeItem(atPath: f.common + "/rebase-merge")

        try f.plain(["pack-refs", "--all"])
        // Restated (integration report, E18): the resolver's step 5a (`ResolverFiles.fileChildren`, this same landing)
        // now refuses a `packed-refs` that is a link with `linkBelowRoot` before the look runs, so the look meets one only
        // when the link appears between the resolution and the look: its identity is taken before the link is planted.
        let before = try #require(HostGitLocationResolver.identity(of: location))
        let packed = f.scratch + "/packed-refs-elsewhere"
        try FileManager.default.moveItem(atPath: f.common + "/packed-refs", toPath: packed)
        try FileManager.default.createSymbolicLink(atPath: f.common + "/packed-refs", withDestinationPath: packed)
        #expect(HostGitLocationResolver.identity(of: location) == nil)
        #expect(HostGitLocationResolver.checkCommonDirectoryChildren(f.common) == .linkBelowRoot)
        let link = try #require(GitRunner.HostGitTestHooks.autostashLook(location, taken: before))
        #expect(link.code == "unreadable-packed-refs" && link.refusal == .linkBelowRoot)
        try FileManager.default.removeItem(atPath: f.common + "/packed-refs")
        try FileManager.default.moveItem(atPath: packed, toPath: f.common + "/packed-refs")

        try "\(String(repeating: "b", count: 40))\n".write(
            toFile: f.common + "/MERGE_AUTOSTASH", atomically: true, encoding: .utf8)
        let loose = try #require(GitRunner.HostGitTestHooks.autostashLook(location))
        #expect(loose.code == "merge" && loose.refusal == nil)
    }

    /// Through the runner: a `rebase-merge` that is a file refuses a `commit` with a location refusal (by the gate, or by
    /// the resolver before it), never with M16; a planted `MERGE_AUTOSTASH` refuses it with M16, whose text names the
    /// work tree's folder ("repo") and leads with `git merge --quit`, and whose notice carries the work tree. Before this
    /// round the first was M16 (unless the resolver refused first), and M16 named no folder. Protects the gate in
    /// `prepareHardened`.
    @Test func theRunnerRefusesWithTheRightTextAndTheFolder() async throws {
        let f = try E6Fixture()
        defer { f.cleanup() }
        try "not a folder\n".write(toFile: f.common + "/rebase-merge", atomically: true, encoding: .utf8)
        var first: HostGitRefusal?
        do {
            _ = try await f.scope { try await f.runner.run(["commit", "--allow-empty", "-m", "x"], in: f.repo) }
            Issue.record("expected a refusal")
        } catch let refusal as HostGitRefusal {
            first = refusal
        }
        if case .location? = first {} else { Issue.record("not a location refusal: \(String(describing: first))") }
        try FileManager.default.removeItem(atPath: f.common + "/rebase-merge")

        let stash = try f.plantableStash()
        try "\(stash)\n".write(toFile: f.common + "/MERGE_AUTOSTASH", atomically: true, encoding: .utf8)
        let capture = HostGitLogCapture()
        var second: HostGitRefusal?
        do {
            _ = try await f.scope(capture: capture) {
                try await f.runner.run(["commit", "--allow-empty", "-m", "x"], in: f.repo)
            }
            Issue.record("expected M16")
        } catch let refusal as HostGitRefusal {
            second = refusal
        }
        let text = try #require(second?.description)
        // Round 6h (H3-D159): for the chat's agent, right after the fixed lead.
        // Round 6i (class T): the place words are the product's own `autostashPlace`, then one space and the fixed lead.
        // Round 6k (class T, RJ5-7, M16''): then a comma and one space before the lead.
        let place = HostGitRefusal.autostashPlace(f.repo)
        #expect(place.contains("the folder \u{201C}repo\u{201D}"), "\(place)")
        #expect(text.contains(place + ", " + HostGitRefusal.agentCommandLead + "`git merge --quit`"))
        let notice = try #require(capture.notices.first { $0.kind == .autostashPresent })
        #expect(notice.workTree == f.repo)
        #expect(f.calls(verb: "commit").isEmpty)
    }

    /// An entry `<oid> MERGE_AUTOSTASH` whose name straddles the boundary between two of the search's chunks is found
    /// (the gate refuses `commit` with M16, code `packed-refs`). The file has no `sorted` trait, so git itself reads the
    /// out-of-order line too (review A1 S4-2). Round 6d found it as well (behaviour unchanged): this pins that the
    /// chunked search of round 6e keeps the answer. Protects `packedRefsHoldAutostash` and `PackedRefsScan`.
    @Test func aPackedEntryAtAChunkBoundaryIsFound() async throws {
        #if !os(Windows)
        let f = try E6Fixture()
        defer { f.cleanup() }
        let stash = try f.plantableStash()
        let head = try f.plain(["rev-parse", "HEAD"]).out.trimmingCharacters(in: .whitespacesAndNewlines)
        let chunk = GitRunner.HostGitTestHooks.packedRefsChunkSize
        // The entry's line starts so that the chunk boundary falls 7 bytes into the name (`MERGE_A|UTOSTASH`).
        let lineStart = chunk - (stash.utf8.count + 1 + 7)
        var text = "# pack-refs with: peeled fully-peeled \n"
        var index = 0
        while true {
            let line = "\(head) refs/tags/t\(index)-" + String(repeating: "f", count: 80) + "\n"
            guard text.utf8.count + line.utf8.count <= lineStart - 200 else { break }
            text += line
            index += 1
        }
        // The last filler line fills exactly up to `lineStart`.
        let base = "\(head) refs/tags/last-"
        let fill = lineStart - text.utf8.count - base.utf8.count - 1
        try #require(fill > 0)
        text += base + String(repeating: "g", count: fill) + "\n"
        try #require(text.utf8.count == lineStart)
        text += "\(stash) MERGE_AUTOSTASH\n\(head) refs/heads/main\n"
        try text.write(toFile: f.common + "/packed-refs", atomically: true, encoding: .utf8)
        let hash = HostGitNotices.repositoryHash(commonDirectory: f.common)
        let capture = HostGitLogCapture()
        do {
            _ = try await f.scope(capture: capture) {
                try await f.runner.run(["commit", "--allow-empty", "-m", "x"], in: f.repo)
            }
            Issue.record("expected M16")
        } catch let refusal as HostGitRefusal {
            #expect(refusal == .autostashPresent(verb: "commit", repositoryHash: hash, folder: f.repo))
        }
        #expect(capture.lines.contains { $0.line.hasSuffix("reason=autostash-packed-refs") })
        #expect(f.calls(verb: "commit").isEmpty)
        #endif
    }

    // MARK: Item 7, the lock's own failure (review A1, S3-6)

    /// A `P/.lock` that cannot be used (a link) refuses a config-writing call with `buildFailed`, not M26 ("another copy
    /// of Nucleic is working in this repository", untrue here); the notice carries `build-failed`. Before this round the
    /// runner reported every lock failure as `repositoryBusy`. Protects `HostGitHeldRepositoryLock.acquire` and its
    /// caller (and, by the same helper, the pending replay's `lockFailure`).
    @Test func aLockFileThatIsALinkIsNotReportedAsBusy() async throws {
        #if !os(Windows)
        let f = try E6Fixture()
        defer { f.cleanup() }
        let status = try await f.scope { try await f.runner.run(["status", "--porcelain"], in: f.repo) }
        #expect(status.ok, "\(status.stderr)")
        let profile = HostGitProfile.profileDirectory(commonDirectory: f.common, adminDirectoryName: nil, dataRoot: f.dataRoot)
        let folder = try #require(HostPathBytes.parent(profile))
        let lock = folder + "/" + HostGitRepositoryFileLock.fileName
        try? FileManager.default.removeItem(atPath: lock)
        try Data().write(to: URL(fileURLWithPath: f.scratch + "/elsewhere-lock"))
        try FileManager.default.createSymbolicLink(atPath: lock, withDestinationPath: f.scratch + "/elsewhere-lock")
        let hash = HostGitNotices.repositoryHash(commonDirectory: f.common)
        let capture = HostGitLogCapture()
        do {
            _ = try await f.scope(capture: capture) {
                try await f.runner.run(["config", "user.name", "Someone Else"], in: f.repo)
            }
            Issue.record("expected the profile refusal")
        } catch let refusal as HostGitRefusal {
            #expect(refusal == .profileUnavailable(.buildFailed, repositoryHash: hash))
        }
        #expect(capture.notices.contains { $0.kind == .profileUnavailable && $0.detail == "build-failed" })
        #expect(!capture.notices.contains { $0.detail == HostGitProfileFailure.repositoryBusy.detailCode })
        #endif
    }

    // MARK: Item 8, new repositories are in the files format (review A2, A2-6)

    /// An `init` inside an agent-writable root gets `--ref-format=files` right after the verb when the host git knows the
    /// option (the recording git says 2.56.1), and the caller's `GIT_DEFAULT_REF_FORMAT=reftable` never reaches git; the
    /// repository made is in the files format. A host git older than 2.44 gets no flag (it would refuse it). Before
    /// this round the flag was never inserted and the variable reached git. Needs a real git of 2.44 or later. Protects
    /// the insertion in `prepareHardened` and `absentKeys`.
    @Test func initInsideARootMakesAFilesRepository() async throws {
        for version in ["2.56.1", "2.43.0"] {
            let f = try E6Fixture(version: version)
            defer { f.cleanup() }
            let folder = f.agent + "/fresh"
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
            let seen = f.scratch + "/ref-format.log"
            try f.setAction("init", "printf 'REF=%s\\n' \"${GIT_DEFAULT_REF_FORMAT-unset}\" >> '\(seen)'")
            let result = try await f.scope {
                try await f.runner.run(["init", "-q", "-b", "main"], in: folder, env: ["GIT_DEFAULT_REF_FORMAT": "reftable"])
            }
            #expect(result.ok, "\(version): \(result.stderr)")
            let call = try #require(f.calls(verb: "init").first)
            let verbAt = try #require(call.args.firstIndex(of: "init"))
            let inserted = verbAt + 1 < call.args.count && call.args[verbAt + 1] == "--ref-format=files"
            #expect(inserted == (version == "2.56.1"), "\(version): \(call.args.suffix(4))")
            #expect(try String(contentsOfFile: seen, encoding: .utf8) == "REF=unset\n", "\(version)")
            let head = try String(contentsOfFile: folder + "/.git/HEAD", encoding: .utf8)
            #expect(head == "ref: refs/heads/main\n", "\(version)")
        }
    }

    /// Outside every agent-writable root the user's own choice stands: no flag is inserted. Protects the condition
    /// of the insertion (only an `init` or `clone` the no-location rule governs).
    @Test func initOutsideEveryRootGetsNoFlag() async throws {
        let f = try E6Fixture()
        defer { f.cleanup() }
        let folder = f.scratch + "/outside/fresh"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        let result = try await f.scope { try await f.runner.run(["init", "-q", "-b", "main"], in: folder) }
        #expect(result.ok, "\(result.stderr)")
        let call = try #require(f.calls(verb: "init").first)
        #expect(!call.args.contains("--ref-format=files"))
    }

    // MARK: Item 7, `remote.<name>.proxy` for an exempt repository (review A1, S3-9)

    /// An exempt repository's own `remote.origin.proxy` and `remote.origin.proxyAuthMethod` are carried into its profile
    /// once; a repository that is not exempt carries neither. Before this round neither was carried for any repository.
    /// Protects `exemptOnly`'s two keys and `ProfileKeyGuard.isExemptKey`'s `remote` rule.
    @Test func exemptRepositoryCarriesItsRemoteProxyOnce() async throws {
        let f = try E6Fixture()
        defer { f.cleanup() }
        try f.plain(["remote", "add", "origin", "https://example.invalid/team/repo.git"])
        try f.plain(["config", "remote.origin.proxy", "http://proxy.example.invalid:3128"])
        try f.plain(["config", "remote.origin.proxyAuthMethod", "basic"])
        func profileText(exempt: Bool) async throws -> String {
            let trust = HostGitTrustSnapshot(
                recordedCommonDirectories: [f.common], agentWritableRoots: [f.scratch + "/no-root-here"],
                exemptCommonDirectories: exempt ? [f.common] : [])
            let dataRoot = URL(fileURLWithPath: f.scratch + "/data-\(exempt)", isDirectory: true)
            try FileManager.default.createDirectory(at: dataRoot, withIntermediateDirectories: true)
            _ = try await f.scope(trust: trust, dataRoot: dataRoot) { try await f.runner.run(["status"], in: f.repo) }
            let profile = HostGitProfile.profileDirectory(commonDirectory: f.common, adminDirectoryName: nil, dataRoot: dataRoot)
            return (try? String(contentsOfFile: profile + "/config", encoding: .utf8)) ?? ""
        }
        let exempt = try await profileText(exempt: true)
        #expect(exempt.components(separatedBy: "proxy.example.invalid:3128").count - 1 == 1)
        #expect(exempt.lowercased().components(separatedBy: "proxyauthmethod").count - 1 == 1)
        let sandboxed = try await profileText(exempt: false)
        #expect(!sandboxed.contains("proxy.example.invalid"))
        #expect(!sandboxed.lowercased().contains("proxyauthmethod"))
    }
}

// MARK: - Helpers (private to this file)

private let e6WorkTree = "/nucleic-tests/e6/project"
private let e6Profile = "/nucleic-tests/e6/data/host-git/0123456789abcdef/main"

/// A request for `prepare`: located at `location` (the fixed project by default; nil for a call with no location, which
/// then gets the no-location profile), `path` the inherited `PATH` (none when empty).
private func e6Request(
    _ arguments: [String], programs: HostGitUserPrograms = .none, path: String = "",
    location: HostGitLocation? = HostGitLocation(
        workTree: e6WorkTree, gitDirectory: e6WorkTree + "/.git", commonDirectory: e6WorkTree + "/.git",
        isLinkedWorktree: false),
    cwd: String = e6WorkTree, caller: [String: String] = [:], inherited: [String: String] = [:]
) -> HostGitSpawnRequest {
    let kind = HostGitHardening.profileKind(of: arguments, hasLocation: location != nil)
    let read = kind == .appOwned
        ? HostGitReadLocation(commonDirectory: e6Profile, globalConfigPath: e6Profile + "/global", requiredFilters: [],
                              isPartialClone: false, partialCloneFetchMatchesPlainGit: true, stagingUnavailable: nil)
        : nil
    var environment = inherited
    if !path.isEmpty { environment["PATH"] = path }
    let trust = HostGitTrustSnapshot(
        recordedCommonDirectories: [location?.commonDirectory ?? e6WorkTree + "/.git"],
        agentWritableRoots: ["/nucleic-tests/e6"], exemptCommonDirectories: [])
    return HostGitSpawnRequest(
        executable: HostGitExecutable(path: "/usr/bin/git", version: HostGitVersion(major: 2, minor: 56, patch: 1)),
        isGit: true, arguments: arguments, callerEnvironment: caller, inheritedEnvironment: environment, cwd: cwd,
        location: location, profileKind: kind, readLocation: read,
        noLocationGlobalConfigPath: "/nucleic-tests/e6/data/host-git/global", userPrograms: programs, gitLFSPath: nil,
        policy: .standard, trust: trust, extraPins: [], keepsRepositoryPrograms: false)
}

private func prepared(_ request: HostGitSpawnRequest) throws -> HostGitPreparedCommand {
    try HostGitHardening.prepare(request).get()
}

/// The `verbRefusedInProfile` argument for a call with no location, nil when prepared.
private func refusedNoLocation(_ arguments: [String]) -> String? {
    switch HostGitHardening.prepare(e6Request(arguments, location: nil, cwd: "/nucleic-tests/e6")) {
    case .success: return nil
    case .failure(.verbRefusedInProfile(let argument)): return argument
    case .failure(let other): return "other: \(other)"
    }
}

/// The last value of each leading `-c` key (lower-cased), as git reads the command line.
private func lastValues(_ command: HostGitPreparedCommand) -> [String: String] {
    var values: [String: String] = [:]
    var index = 0
    let arguments = command.arguments
    while index + 1 < arguments.count, ["-c", "-C", "--git-dir", "--work-tree"].contains(arguments[index]) {
        if arguments[index] == "-c" {
            let entry = arguments[index + 1]
            if let equals = entry.firstIndex(of: "=") {
                values[entry[..<equals].lowercased()] = String(entry[entry.index(after: equals)...])
            }
        }
        index += 2
    }
    return values
}

private func count(_ entries: [(String, String)]) -> [String: String] {
    var environment = ["GIT_CONFIG_COUNT": String(entries.count)]
    for (index, entry) in entries.enumerated() {
        environment["GIT_CONFIG_KEY_\(index)"] = entry.0
        environment["GIT_CONFIG_VALUE_\(index)"] = entry.1
    }
    return environment
}

private struct E6Scratch {
    let path: String

    init() throws {
        TestProcessGuards.install()  // integration round 5a: the developer-free git settings (assigned item a)
        let base = (NSTemporaryDirectory() as NSString).appendingPathComponent("hostgit-6e-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
        path = E6Fixture.realPath(base)
    }

    /// An executable stub `name` that exits 1.
    func executable(_ name: String) throws {
        try "#!/bin/sh\nexit 1\n".write(toFile: path + "/" + name, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path + "/" + name)
    }

    func remove() {
        try? FileManager.default.removeItem(atPath: path)
    }
}

private struct E6Call {
    var args: [String] = []

    var verb: String? {
        let withValue: Set<String> = ["-c", "-C", "--git-dir", "--work-tree", "--namespace", "--exec-path", "--config-env"]
        var index = 0
        while index < args.count {
            guard args[index].utf8.first == 0x2D else { return args[index] }
            index += withValue.contains(args[index]) ? 2 : 1
        }
        return nil
    }
}

private struct E6Shell {
    let status: Int32
    let out: String
    let err: String
}

/// A throwaway agent root holding one repository, a data root, and a recording `git` that reports `version` (logs its
/// argv, runs an optional action, then the real git), as round 6d's fixture does. Used from one test task only (never
/// captured by a `@Sendable` closure).
private final class E6Fixture {
    let scratch: String
    let agent: String
    let dataRoot: URL
    let bin: String
    let log: String
    let action: String
    let realGit: String
    let repo: String

    var common: String { repo + "/.git" }
    var runner: GitRunner { GitRunner(executable: bin + "/git") }

    init(version: String = "2.56.1") throws {
        let base = (NSTemporaryDirectory() as NSString).appendingPathComponent("hostgit-6e-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
        scratch = E6Fixture.realPath(base)
        agent = scratch + "/agent"
        dataRoot = URL(fileURLWithPath: scratch + "/data", isDirectory: true)
        bin = scratch + "/bin"
        log = scratch + "/calls.log"
        action = scratch + "/action.sh"
        for folder in [agent, dataRoot.path, bin] {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        }
        guard let found = E6Fixture.findRealGit() else {
            throw GitError.spawnFailed("git: not found on PATH (the recording git needs a real git)")
        }
        realGit = found
        repo = agent + "/repo"
        let script = """
            #!/bin/sh
            if [ "$#" -eq 1 ] && [ "$1" = "version" ]; then echo "git version \(version)"; exit 0; fi
            {
              echo "CALL"
              for a in "$@"; do printf 'ARG %s\\n' "$a"; done
              echo "END"
            } >> '\(log)'
            if [ -f '\(action)' ]; then . '\(action)'; fi
            exec '\(realGit)' "$@"

            """
        try script.write(toFile: bin + "/git", atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bin + "/git")
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        try plain(["init", "-q", "-b", "main"])
        try plain(["config", "user.name", "Runner Test"])
        try plain(["config", "user.email", "runner@test.invalid"])
        try plain(["config", "commit.gpgsign", "false"])
        try "# repo\n".write(toFile: repo + "/README.md", atomically: true, encoding: .utf8)
        try plain(["add", "README.md"])
        try plain(["commit", "-q", "-m", "initial"])
    }

    func cleanup() {
        try? FileManager.default.removeItem(atPath: scratch)
    }

    func trust() -> HostGitTrustSnapshot {
        HostGitTrustSnapshot(recordedCommonDirectories: [common], agentWritableRoots: [agent], exemptCommonDirectories: [])
    }

    func scope<T: Sendable>(
        trust: HostGitTrustSnapshot? = nil, capture: HostGitLogCapture? = nil, dataRoot: URL? = nil,
        _ body: () async throws -> T
    ) async throws -> T {
        try await NucleicPaths.$testDataRoot.withValue(dataRoot ?? self.dataRoot) {
            try await HostGitTrust.$override.withValue(trust ?? self.trust()) {
                try await HostGitNotices.$testCapture.withValue(capture ?? HostGitLogCapture()) {
                    try await body()
                }
            }
        }
    }

    /// A branch `side` one commit ahead of `main` (a new file), `main` checked out again.
    func prepareSideBranch() throws {
        try plain(["checkout", "-q", "-b", "side"])
        try "side\n".write(toFile: repo + "/side.txt", atomically: true, encoding: .utf8)
        try plain(["add", "side.txt"])
        try plain(["commit", "-q", "-m", "side"])
        try plain(["checkout", "-q", "main"])
    }

    /// A stash-shaped commit (plain `stash create`) whose tree adds `marker.txt`; the work tree is clean afterwards.
    func plantableStash() throws -> String {
        try "planted\n".write(toFile: repo + "/marker.txt", atomically: true, encoding: .utf8)
        try plain(["add", "marker.txt"])
        let stash = try plain(["stash", "create"]).out.trimmingCharacters(in: .whitespacesAndNewlines)
        try plain(["reset", "-q", "--hard"])
        try? FileManager.default.removeItem(atPath: repo + "/marker.txt")
        return stash
    }

    func setAction(_ verb: String, _ script: String) throws {
        try "case \" $* \" in *\" \(verb) \"*) \(script) ;; esac\n".write(toFile: action, atomically: true, encoding: .utf8)
    }

    @discardableResult
    func plain(_ args: [String]) throws -> E6Shell {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: realGit)
        process.arguments = args
        process.currentDirectoryURL = URL(fileURLWithPath: repo)
        process.environment = [
            "HOME": scratch, "PATH": "/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin",
            "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null",
        ]
        let out = Pipe()
        let err = Pipe()
        process.standardOutput = out
        process.standardError = err
        process.standardInput = FileHandle.nullDevice
        try process.run()
        let outData = out.fileHandleForReading.readDataToEndOfFile()
        let errData = err.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let result = E6Shell(
            status: process.terminationStatus, out: String(decoding: outData, as: UTF8.self),
            err: String(decoding: errData, as: UTF8.self))
        guard result.status == 0 else {
            throw GitError.commandFailed(command: "git " + args.joined(separator: " "), status: result.status, stderr: result.err)
        }
        return result
    }

    func calls(verb: String) -> [E6Call] {
        let text = (try? String(contentsOfFile: log, encoding: .utf8)) ?? ""
        var calls: [E6Call] = []
        var current: E6Call?
        for line in text.components(separatedBy: "\n") {
            if line == "CALL" {
                current = E6Call()
            } else if line == "END", let call = current {
                calls.append(call)
                current = nil
            } else if line.hasPrefix("ARG ") {
                current?.args.append(String(line.dropFirst(4)))
            }
        }
        return calls.filter { $0.verb == verb }
    }

    private static func findRealGit() -> String? {
        let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
        let entries = path.split(separator: ":").map(String.init) + ["/usr/bin", "/usr/local/bin", "/opt/homebrew/bin"]
        for entry in entries where entry.hasPrefix("/") {
            let candidate = entry + "/git"
            if FileManager.default.isExecutableFile(atPath: candidate) { return realPath(candidate) }
        }
        return nil
    }

    static func realPath(_ path: String) -> String {
        guard let resolved = realpath(path, nil) else { return path }
        defer { free(resolved) }
        return String(cString: resolved)
    }
}
